module TestCenter
  module Helper
    module MultiScanManager
      class ParallelTestBatchWorker < TestBatchWorker
        require 'securerandom'
        require 'colorize'
        
        attr_reader :pid
        
        DEFAULT_BATCH_INACTIVITY_TIMEOUT = 900
        DEFAULT_BATCH_NO_PROGRESS_TIMEOUT = 2400
        DEFAULT_BATCH_STALL_KILL_GRACE = 120
        DEFAULT_BATCH_STALL_REPRIEVE_COUNT = 1
        DEFAULT_KILLED_WORKER_REAP_GRACE = 60

        def initialize(options)
          super(options)
          @pipe_endpoint = nil
          @abandoned = false
          @stall_reprieves_given = 0
          reset_stall_escalation
        end

        def abandoned?
          @abandoned == true
        end

        def killed_worker_reap_grace
          @options.fetch(:killed_worker_reap_grace, DEFAULT_KILLED_WORKER_REAP_GRACE)
        end

        # SIGKILL does not remove a process stuck in an uninterruptible kernel wait, and a worker
        # wedged on a simulator is exactly that, so waiting on one can take hours or never end.
        # Give a stopped worker a short grace period, then give up and let its batch count as failed.
        def wait_for_exit
          return if @pid.nil?
          return Process.wait(@pid) unless @worker_killed

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + killed_worker_reap_grace
          loop do
            return if Process.waitpid(@pid, Process::WNOHANG)
            break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

            sleep 0.1
          end
          @abandoned = true
          FastlaneCore::UI.important(
            "Batch ##{@options[:batch_index] + 1} was still there #{killed_worker_reap_grace} seconds after it was stopped; giving up on it"
          )
        rescue Errno::ECHILD
          nil
        end

        def state=(new_state)
          super(new_state)
        end

        def process_results
          # This is performed in the Parent process
          stop_test_status_monitor
          @pid = nil
          # An abandoned worker still holds its end of the pipe, so reading it would block here
          # for exactly as long as waiting on the process would have.
          result = abandoned? ? nil : @reader.gets
          @reader.close
          passed = result.to_s.chomp == 'true'
          @options[:test_batch_results] << passed
          unless passed
            $stdout.puts("[worker #{@options[:batch_index] + 1}] Batch FAILED; details: #{@log_filepath}")
            $stdout.flush
          end
          self.state = :ready_to_work
        end

        def run(run_options)
          self.state = :working

          # The run id has to be settled before the pipe is opened: it names the worker's own log.
          @options[:buildlog_run_id] = "run-#{SecureRandom.hex(8)}"
          @monitor_log_path = File.join(@options[:buildlog_path], @options[:buildlog_run_id]) if @options[:buildlog_path]
          open_interprocess_communication
          @pid = Process.fork do
            tests_passed = false
            begin
              reroute_stdout_to_logfile
              tests_passed = super(run_options)
            rescue StandardError => e
              puts e.message
              puts e.backtrace.inspect
            ensure
              print_final_results(tests_passed)
              handle_child_process_results(tests_passed)
              exit!
            end
          end
          close_parent_process_writer
          # The next batch of this worker gets a simulator this one has used.
          @options.delete(:pristine_simulators)
          start_test_status_monitor if @monitor_log_path
        end

        def print_final_results(tests_passed)
          FastlaneCore::UI.verbose("All tests passed for batch #{@options[:batch_index] + 1}? #{tests_passed}")
        end

        def open_interprocess_communication
          # This is performed in the Parent process in preparation to setup
          # the STDOUT and STDOUT for printing messages from the Child process
          # to a file. This is done so that when multiple processes write
          # messages, they will not be written to the console in a broken
          # interlaced manner.
          @reader, @writer = IO.pipe
          @log_filepath = File.join(worker_log_directory, worker_log_name)
        end

        # The worker's own stdout and stderr are the only place xcodebuild's error text is written
        # down: the tee'd scan log carries stdout alone, so a batch that dies before its first test
        # leaves a bare "*** If you believe this error represents a bug" banner there and nothing
        # that says why. A temporary directory takes that away with the workspace, so keep the log
        # beside the scan logs, where whoever archives those will find it.
        def worker_log_directory
          return Dir.mktmpdir if @options[:buildlog_path].nil?

          FileUtils.mkdir_p(@options[:buildlog_path])
          @options[:buildlog_path]
        end

        # Named .log so that collecting the worker's scan logs picks it up, and stamped with the run
        # id because one worker runs batch after batch into the same directory.
        def worker_log_name
          name = "parallel-test-batch-#{@options[:batch_index] + 1}"
          name += "-#{@options[:buildlog_run_id]}" if @options[:buildlog_run_id]
          "#{name}.log"
        end

        def reroute_stdout_to_logfile
          @reader.close # we are now in the subprocess. Write all stdout to the
          # log file to prevent interlaced messages
          @logfile = File.open(@log_filepath, 'w')
          @logfile.sync = true
          $stdout.reopen(@logfile)
          $stderr.reopen(@logfile)
        end

        def handle_child_process_results(tests_passed)
          # as suggested by the method name, this is done in the Child process
          @logfile.close
          @writer.puts tests_passed.to_s
          @writer.close
        end

        def close_parent_process_writer
          @writer.close
        end

        def start_test_status_monitor
          @stop_test_status_monitor = false
          arm_stall_watchdog
          @test_status_monitor = Thread.new do
            offsets = {}
            loop do
              read_test_statuses(offsets)
              break if @stop_test_status_monitor

              unless batch_finished?
                shutdown_stalled_simulators_if_needed
                stop_stalled_xcodebuild_if_needed
                kill_stalled_worker_if_needed
              end
              sleep 0.1
            end
          end
        end

        # The pool reaps its workers one at a time, and only the reaped one gets its monitor
        # stopped, so a worker that finishes early waits as a zombie while the slowest batch runs
        # — tens of minutes. Its scan log stopped growing the moment its batch ended, which by the
        # inactivity measure alone is indistinguishable from a wedged worker. The child writes its
        # result to the pipe just before it exits, and its death closes the pipe either way, so a
        # readable pipe means the batch is over and there is nothing left to guard. Peeking does
        # not consume it, so #process_results still reads the result later.
        def batch_finished?
          return false if @reader.nil? || @reader.closed?

          !@reader.wait_readable(0).nil?
        rescue IOError
          true
        end

        # A worker is reused for batch after batch, so the watchdog is armed for each run.
        def arm_stall_watchdog
          @worker_killed = false
          @abandoned = false
          reset_stall_escalation
          note_worker_output
          # Seeds both clocks and, because the kill flag is already cleared above, hands this
          # batch its own reprieves.
          note_batch_progress
        end

        # Output after an escalation means the batch is alive again, usually because the step that
        # just ran sent it into a retry. Start the ladder over so a second stall in the same batch
        # is caught as well.
        def reset_stall_escalation
          @escalation_reason = nil
          @simulators_shut_down = false
          @simulators_shut_down_at = nil
          @xcodebuild_stopped = false
          @xcodebuild_stopped_at = nil
        end

        def seconds_since(timestamp)
          return 0 if timestamp.nil?

          Process.clock_gettime(Process::CLOCK_MONOTONIC) - timestamp
        end

        def silent_since?(timestamp)
          return false if timestamp.nil? || @last_worker_output_at.nil?

          @last_worker_output_at <= timestamp
        end

        def no_progress_since?(timestamp)
          return false if timestamp.nil? || @last_batch_progress_at.nil?

          @last_batch_progress_at <= timestamp
        end

        # Each rung of the ladder has to be judged by the same measure that started it. A batch
        # caught by the no-progress measure is writing the whole time, so asking whether it has
        # been silent would hold the ladder on its first rung forever.
        def stalled_since?(timestamp)
          return no_progress_since?(timestamp) if @escalation_reason == :no_progress

          silent_since?(timestamp)
        end

        def stall_phrase
          @escalation_reason == :no_progress ? 'stuck' : 'silent'
        end

        def batch_stall_kill_grace
          @options.fetch(:batch_stall_kill_grace, DEFAULT_BATCH_STALL_KILL_GRACE)
        end

        # Shutting the simulator down only frees the worker if xcodebuild notices that its device
        # is gone. When it does not, end xcodebuild itself: the worker's pty then reaches its end,
        # scan raises a build failure like any other, and the batch is run again by the worker that
        # already owns it. Killing the worker instead would take that retry down with it, because
        # the retry lives in the worker process.
        def stop_stalled_xcodebuild_if_needed
          return if @xcodebuild_stopped
          return unless @simulators_shut_down
          return if batch_stall_kill_grace <= 0
          return if @pid.nil?
          return unless stalled_since?(@simulators_shut_down_at)
          return if seconds_since(@simulators_shut_down_at) <= batch_stall_kill_grace

          @xcodebuild_stopped = true
          @xcodebuild_stopped_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          FastlaneCore::UI.important(
            "Batch ##{@options[:batch_index] + 1} is still #{stall_phrase} #{batch_stall_kill_grace} seconds after its simulator was shut down; stopping its xcodebuild"
          )
          kill_descendants(@pid)
        end

        # Deepest first, so a parent cannot spawn a replacement for a child that was already killed.
        def kill_descendants(pid)
          descendant_pids(pid).reverse_each do |descendant|
            Process.kill('KILL', descendant)
          rescue Errno::ESRCH, Errno::EPERM
            # It exited between the listing and the signal, or it is not ours to end.
          end
        end

        def descendant_pids(pid)
          children = `pgrep -P #{pid} 2>/dev/null`.split.map(&:to_i)
          children + children.flat_map { |child| descendant_pids(child) }
        rescue StandardError
          []
        end

        # Last resort: xcodebuild is gone and the worker still writes nothing, so nothing short of
        # ending it will free the pool. The batch is lost — the pool reads a failed batch and moves
        # on instead of waiting for the job's own timeout.
        def kill_stalled_worker_if_needed
          return if @worker_killed
          return unless @xcodebuild_stopped
          return if batch_stall_kill_grace <= 0
          return if @pid.nil?
          return unless stalled_since?(@xcodebuild_stopped_at)
          return if seconds_since(@xcodebuild_stopped_at) <= batch_stall_kill_grace

          @worker_killed = true
          FastlaneCore::UI.important(
            "Batch ##{@options[:batch_index] + 1} is still #{stall_phrase} #{batch_stall_kill_grace} seconds after its xcodebuild was stopped; stopping the worker"
          )
          begin
            Process.kill('KILL', @pid)
          rescue Errno::ESRCH
            # The worker finished between the check and the signal.
          end
        end

        def note_worker_output
          @last_worker_output_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return if @worker_killed
          return unless @simulators_shut_down

          case @escalation_reason
          when :silence
            reset_stall_escalation
          when :no_progress
            note_retry_after_stopped_xcodebuild if @xcodebuild_stopped
          end
        end

        def batch_stall_reprieve_count
          @options.fetch(:batch_stall_reprieve_count, DEFAULT_BATCH_STALL_REPRIEVE_COUNT)
        end

        # Stopping xcodebuild is meant to buy a retry inside the worker, and a retry spends minutes
        # booting a simulator and installing the app before any test finishes. Judged by the measure
        # that started the ladder, it still reads as the same stall, so the last rung takes down the
        # retry the step before it just bought. In this one window output is the only proof of life
        # a retry can give, so take it — and start the batch's own clock over, because the retry is
        # a fresh attempt at the batch and the ladder would otherwise fire again before it boots.
        #
        # Only so many times, though: a retry that stalls the same way is spared the same way, and
        # an unbounded reprieve trades the lost batch for the whole job's timeout. Spending the
        # batch's window twice over is worth one retry; it is not worth a night.
        def note_retry_after_stopped_xcodebuild
          return if @stall_reprieves_given >= batch_stall_reprieve_count

          @stall_reprieves_given += 1
          @last_batch_progress_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          reset_stall_escalation
        end

        # A test that reports passed, failed or skipped is the only proof that the batch is moving.
        # Output on its own is not: a batch whose every test runs into the XCTest timeout keeps
        # printing relaunch chatter for hours without finishing a single one.
        def note_batch_progress
          @last_batch_progress_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return if @worker_killed

          # A finished test is the one thing that proves the batch is moving, so it hands the
          # reprieves back too: whatever stalls this batch next is a stall of its own.
          @stall_reprieves_given = 0
          reset_stall_escalation
        end

        def seconds_since_worker_output
          return 0 if @last_worker_output_at.nil?

          Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_worker_output_at
        end

        def seconds_since_batch_progress
          return 0 if @last_batch_progress_at.nil?

          Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_batch_progress_at
        end

        def batch_inactivity_timeout
          @options.fetch(:batch_inactivity_timeout, DEFAULT_BATCH_INACTIVITY_TIMEOUT)
        end

        def batch_no_progress_timeout
          @options.fetch(:batch_no_progress_timeout, DEFAULT_BATCH_NO_PROGRESS_TIMEOUT)
        end

        def stall_reason
          if batch_inactivity_timeout.positive? && seconds_since_worker_output > batch_inactivity_timeout
            :silence
          elsif batch_no_progress_timeout.positive? && seconds_since_batch_progress > batch_no_progress_timeout
            :no_progress
          end
        end

        def stall_description
          if @escalation_reason == :no_progress
            "finished no test for #{batch_no_progress_timeout} seconds"
          else
            "wrote nothing for #{batch_inactivity_timeout} seconds"
          end
        end

        # A wedged xcodebuild writes nothing and burns no CPU, so no exception ever reaches the
        # worker: it stays blocked reading the pty and the pool waits for it until the job's own
        # timeout. Shutting its simulator down is what frees it by hand, so do that — the batch
        # then fails like any other and the lost batch can be run again.
        #
        # A batch can also wedge while still writing: every test hits the XCTest timeout and
        # xctest relaunches, which prints plenty and finishes nothing. That one is invisible to
        # the inactivity measure, so judge progress as well and run the same ladder for it.
        def shutdown_stalled_simulators_if_needed
          return if @simulators_shut_down

          reason = stall_reason
          return if reason.nil?

          udids = Array(@options[:destination]).map { |destination| destination[/id=([^,]+)/, 1] }.compact
          return if udids.empty?

          @simulators_shut_down = true
          @escalation_reason = reason
          @simulators_shut_down_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          FastlaneCore::UI.important(
            "Batch ##{@options[:batch_index] + 1} #{stall_description}; shutting its simulator down"
          )
          udids.each { |udid| `xcrun simctl shutdown #{udid} 2>/dev/null` }
        end

        def stop_test_status_monitor
          return unless @test_status_monitor

          @stop_test_status_monitor = true
          @test_status_monitor.join
          @test_status_monitor = nil
        end

        def read_test_statuses(offsets)
          log_path = @monitor_log_path || @options[:buildlog_path]
          Dir.glob(File.join(log_path, '**', '*.log')).each do |path|
            File.open(path) do |log|
              current = log_cursor(path, log)
              previous = offsets[path]
              if previous && previous[:inode] == current[:inode] &&
                 previous[:offset] <= log.size &&
                 log.read(previous[:prefix].bytesize) == previous[:prefix]
                log.seek(previous[:offset], IO::SEEK_SET)
                current[:attempts] = previous[:attempts] || {}
                current[:process] = previous[:process]
                current[:language] = previous[:language]
              else
                log.rewind
                current[:attempts] = {}
              end
              while (line = log.gets)
                unless line.end_with?("\n")
                  log.seek(-line.bytesize, IO::SEEK_CUR)
                  break
                end
                note_worker_output
                if (attempt = line.match(/Test Case '-\[([^\]]+)\]' started \(Iteration (\d+) of (\d+)\)\./))
                  current[:attempts][attempt[1]] = [attempt[2].to_i, attempt[3].to_i]
                end
                note_test_language(line, current)
                status = test_status_from_xcodebuild(line, current[:attempts], current[:language])
                if status
                  note_batch_progress
                  $stdout.puts(status)
                  $stdout.flush
                end
              end
              current[:offset] = log.pos
              offsets[path] = current
            end
          rescue Errno::ENOENT
            # A retry can replace the log between listing and opening it.
            offsets.delete(path)
          end
        end

        def log_cursor(path, log = nil)
          File.open(path) { |opened| return log_cursor(path, opened) } unless log

          start = log.pos
          log.rewind
          prefix = log.read(256) || ''
          log.seek(start, IO::SEEK_SET)
          { inode: log.stat.ino, prefix: prefix, offset: log.size }
        end

        # A plan with several configurations runs every test once per language, and xcodebuild does
        # not say which one it is on. It does start a new process for each and hands it the language
        # as an argument, and whatever that process logs carries its pid.
        def note_test_language(line, current)
          if line.match?(/Test Suite '(?:Selected|All) tests' (?:passed|failed)/)
            current[:language] = nil
          elsif (process = line.match(/^\d{4}-\d\d-\d\d \S+ (.+?)\[(\d+):\h+\] /))
            return if process[1] == 'xcodebuild' || process[2] == current[:process]

            current[:process] = process[2]
            current[:language] = language_of_process(process[2])
          end
        end

        # nil for a process that got no language, and for one that has ended already.
        def language_of_process(pid)
          `ps -ww -o command= -p #{pid.to_i}`[/ -AppleLanguages \(?"?([\w-]+)/, 1]
        end

        def test_status_from_xcodebuild(line, attempts = {}, language = nil)
          match = line.match(/Test Case '-\[([^\]]+)\]' (passed|failed|skipped)(?: \(([^)]*)\))?\./)
          if match
            suite, test = match[1].split(' ', 2)
            return unless test

            status = match[2]
            duration = match[3]
            iteration = attempts[match[1]]
          else
            match = line.match(/Test case '(.+)\.([^.'()]+)\(\)' skipped on '[^']+'(?: \(([^)]*)\))?/)
            return unless match

            suite, test, duration = match.captures
            status = 'skipped'
            iteration = nil
          end
          description = "[#{suite.split('.').last}] #{test}"
          description += " (#{duration})" if duration
          if iteration && (status == 'failed' || (status == 'passed' && iteration[0] > 1))
            current, total = iteration
            description += " [attempt #{current}/#{total}]"
          end
          symbol = { 'passed' => '✓', 'failed' => '✗', 'skipped' => 'ø' }.fetch(status)
          # Name the batch: the console is the only place these lines are kept, and without it
          # there is no way to tell which batch was doing what when one of them stalls.
          labels = "[batch #{@options[:batch_index] + 1}]"
          labels += " [#{language}]" if language
          result = "▸ #{symbol} #{labels} #{description}"
          status == 'failed' ? result.red : result.magenta
        end
      end
    end
  end
end
