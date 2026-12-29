module TestCenter
  module Helper
    module MultiScanManager
      # Tests several devices at the same time, each in a process of its own: scan and this plugin
      # keep their state in Scan.config, Scan.devices, Scan.cache and ENV, which threads would share.
      class DeviceProcessPool
        include ProcessTree

        TestDevice = Struct.new(:name, :udid)

        POLL_INTERVAL = 0.2
        # What a cancelled process gets to stop its workers and delete its simulators.
        STOP_GRACE = 30
        OUTPUT_GRACE = 5
        STOP_SIGNALS = %w[TERM INT HUP].freeze

        TESTS_PASSED = 0
        TESTS_FAILED = 1
        CRASHED = 2

        # :cleanup is called with the pid of a device's process, to remove what that process alone
        # has made. The process calls it itself before it ends; only when it was killed and could
        # not do so is it called from here.
        def initialize(devices, process_count, cleanup: nil)
          @devices = devices
          @process_count = process_count
          @cleanup = cleanup
          @running = {}
          @results = []
          @unfinished = []
        end

        # Calls the block for each device in a process of its own, where the block returns whether
        # the tests passed. True when they passed on every device. A device that ended before it had
        # tested everything raises, once the others are done: its reports are missing or incomplete,
        # and nothing in them would tell.
        def run(&block)
          waiting = @devices.dup
          until waiting.empty? && @running.empty?
            start(waiting.shift, &block) while waiting.any? && @running.size < @process_count
            sleep POLL_INTERVAL unless finish_ended_processes
          end
          unless @unfinished.empty?
            FastlaneCore::UI.user_error!("Testing ended before it was done on #{@unfinished.map { |device| "'#{device.name}'" }.join(', ')}, see the log of the device")
          end
          @results.all?
        ensure
          # Empty unless something, usually the cancelled job, broke the loop above.
          stop_running_processes
        end

        private

        def start(device, &block)
          reader, writer = IO.pipe
          parent_pid = Process.pid
          $stdout.flush
          pid = Process.fork do
            reader.close
            # Inherited from the devices started before. Left open, they would keep such a device
            # waiting for somebody to read its output after the main process is gone.
            @running.each_value { |process| process[:output][:reader].close }
            run_in_device_process(device, parent_pid, writer, &block)
          end
          writer.close
          @running[pid] = { device: device, output: forward_output(device, reader) }
        end

        # The devices share one console, so every line has to say which of them it is about.
        # Written in one piece, or two devices could end up on the same line.
        def forward_output(device, reader)
          reader.binmode
          prefix = "[#{device.name}] ".b
          Thread.new do
            reader.each_line { |line| $stdout.write(prefix + line.chomp + "\n") }
          rescue IOError
            nil # closed because something the process left behind kept the other end open
          end.tap { |thread| thread[:reader] = reader }
        end

        def finish_ended_processes
          ended = @running.keys.select do |pid|
            _, status = Process.waitpid2(pid, Process::WNOHANG)
            finish(pid, status) if status
            status
          end
          ended.any?
        end

        def finish(pid, status)
          process = @running.delete(pid)
          close_output(process[:output])
          @results << (status.exitstatus == TESTS_PASSED)
          @unfinished << process[:device] unless [TESTS_PASSED, TESTS_FAILED].include?(status.exitstatus)
          @cleanup&.call(pid) if status.signaled?
          report(process[:device], status)
        end

        def report(device, status)
          case status.exitstatus
          when TESTS_PASSED then FastlaneCore::UI.success("Tests passed on '#{device.name}'")
          when TESTS_FAILED then FastlaneCore::UI.error("Tests failed on '#{device.name}'")
          else FastlaneCore::UI.error("Testing on '#{device.name}' ended before it was done (#{status}); counting it as failed")
          end
        end

        def close_output(thread)
          thread.join(OUTPUT_GRACE)
          thread[:reader].close
          thread.join
        end

        def stop_running_processes
          return if @running.empty?

          FastlaneCore::UI.important("Stopping the tests on #{@running.values.map { |process| "'#{process[:device].name}'" }.join(', ')}")
          @running.each_key { |pid| signal('TERM', pid) }
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STOP_GRACE
          until @running.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            sleep POLL_INTERVAL unless finish_ended_processes
          end
          @running.keys.each do |pid|
            kill_descendants(pid)
            signal('KILL', pid)
            finish(pid, Process.waitpid2(pid).last)
          end
        end

        def signal(name, pid)
          Process.kill(name, pid)
        rescue Errno::ESRCH
          nil
        end

        # Everything below happens in the process of the device. It must end with exit!, because it
        # inherited the at_exit handlers of the main process.
        def run_in_device_process(device, parent_pid, output)
          exit_status = CRASHED
          $stdout.reopen(output)
          $stderr.reopen(output)
          output.close
          $stdout.sync = $stderr.sync = true
          stop_on_first_signal
          stop_with_parent(parent_pid)
          exit_status = yield(device) ? TESTS_PASSED : TESTS_FAILED
        rescue Exception => e # rubocop:disable Lint/RescueException
          # A signal and an exit have to end up here as well.
          report_crash(e)
        ensure
          begin
            ignore_stop_signals
            detach_output if Process.ppid != parent_pid
            kill_descendants(Process.pid) if exit_status == CRASHED
            @cleanup&.call(Process.pid)
          ensure
            exit!(exit_status)
          end
        end

        def report_crash(error)
          FastlaneCore::UI.error("#{error.class}: #{error.message}")
          FastlaneCore::UI.error(error.backtrace.first(15).join("\n")) if error.kind_of?(StandardError) && error.backtrace
        rescue StandardError
          nil # nobody is left to read it
        end

        # A cancelled job signals the whole process tree, and the main process then signals this one
        # again. The second signal must not interrupt the cleanup the first one started.
        def stop_on_first_signal
          STOP_SIGNALS.each do |name|
            Signal.trap(name) do
              ignore_stop_signals
              raise SignalException, "SIG#{name}"
            end
          end
        end

        def ignore_stop_signals
          STOP_SIGNALS.each { |name| Signal.trap(name, 'IGNORE') }
        end

        # A main process that was killed outright stops nobody, so notice that it is gone.
        def stop_with_parent(parent_pid)
          Thread.new do
            sleep POLL_INTERVAL while Process.ppid == parent_pid
            detach_output
            Process.kill('TERM', Process.pid)
          end
        end

        # Writing to a pipe nobody reads any more raises, and would break the cleanup.
        def detach_output
          $stdout.reopen(File::NULL, 'w')
          $stderr.reopen(File::NULL, 'w')
        end
      end
    end
  end
end
