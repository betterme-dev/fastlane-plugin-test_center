module TestCenter::Helper::MultiScanManager
  describe 'ParallelTestBatchWorker' do
    describe '#run' do
      before(:each) do
        allow_any_instance_of(ParallelTestBatchWorker).to receive(:open_interprocess_communication)
        allow_any_instance_of(ParallelTestBatchWorker).to receive(:close_parent_process_writer)
        allow_any_instance_of(ParallelTestBatchWorker).to receive(:reroute_stdout_to_logfile)
        allow_any_instance_of(ParallelTestBatchWorker).to receive(:handle_child_process_results)
        allow_any_instance_of(ParallelTestBatchWorker).to receive(:start_test_status_monitor)
      end

      it 'calls the parent class\'s #run method in a fork block' do
        worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 1 })
        expect(worker).to receive(:exit!)
        expect(worker).to receive(:open_interprocess_communication)
        expect(Process).to receive(:fork) do |&block|
          expect(RetryingScan).to receive(:run)
          block.call()
        end
        expect(worker).to receive(:close_parent_process_writer)
        worker.run({})
      end

      it 'sets :state to working' do
        worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 1 })
        allow(Process).to receive(:fork)
        states = [ worker.state ]
        allow(worker).to receive(:state=) { |new_state| states << new_state }
        worker.run({})
        expect(states).to eq(
          %i[ready_to_work working]
        )
      end

      it 'updates :pid when forking' do
        worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 1 })
        allow(Process).to receive(:fork).and_return(11)
        worker.run({})
        expect(worker.pid).to eq(11)
      end
    end

    # The worker's own stdout and stderr are the only place the error of a batch that died before
    # its first test is written down, and a temporary directory takes it away with the workspace.
    describe '#open_interprocess_communication' do
      it 'keeps the worker log beside the scan logs, stamped with the run id' do
        Dir.mktmpdir do |directory|
          buildlog_path = File.join(directory, 'worker-2-logs')
          worker = ParallelTestBatchWorker.new(
            test_batch_results: [],
            batch_index: 1,
            buildlog_path: buildlog_path,
            buildlog_run_id: 'run-abc123'
          )

          worker.open_interprocess_communication

          expect(worker.instance_variable_get(:@log_filepath)).to eq(
            File.join(buildlog_path, 'parallel-test-batch-2-run-abc123.log')
          )
          expect(Dir.exist?(buildlog_path)).to be(true)
        end
      end

      it 'falls back to a temporary directory when there is no :buildlog_path' do
        worker = ParallelTestBatchWorker.new(test_batch_results: [], batch_index: 0)
        allow(Dir).to receive(:mktmpdir).and_return('/tmp/no-buildlog-path')

        worker.open_interprocess_communication

        expect(worker.instance_variable_get(:@log_filepath)).to eq(
          '/tmp/no-buildlog-path/parallel-test-batch-1.log'
        )
      end

      # One worker runs batch after batch into the same directory, so without the run id each batch
      # would write over the log of the one before it — and #run has to settle the id first.
      it 'already knows the run id when #run opens it' do
        worker = ParallelTestBatchWorker.new(
          test_batch_results: [],
          batch_index: 0,
          buildlog_path: '/tmp/worker-1-logs'
        )
        allow(FileUtils).to receive(:mkdir_p)
        allow(Process).to receive(:fork).and_return(11)
        allow(worker).to receive(:start_test_status_monitor)

        worker.run({})

        expect(worker.instance_variable_get(:@log_filepath)).to match(
          %r{\A/tmp/worker-1-logs/parallel-test-batch-1-run-[0-9a-f]{16}\.log\z}
        )
      end
    end

    describe 'the stalled simulator watchdog' do
      def worker_for(options = {})
        ParallelTestBatchWorker.new(
          {
            test_batch_results: [],
            batch_index: 2,
            destination: ['platform=iOS Simulator,id=A00']
          }.merge(options)
        )
      end

      it 'shuts the batch simulator down when the worker has written nothing for too long' do
        worker = worker_for(batch_inactivity_timeout: 60)
        allow(worker).to receive(:seconds_since_worker_output).and_return(61)

        expect(worker).to receive(:`).with(/xcrun simctl shutdown A00/)

        worker.shutdown_stalled_simulators_if_needed
      end

      it 'leaves the simulator alone while the worker keeps writing' do
        worker = worker_for(batch_inactivity_timeout: 60)
        allow(worker).to receive(:seconds_since_worker_output).and_return(59)

        expect(worker).not_to receive(:`)

        worker.shutdown_stalled_simulators_if_needed
      end

      it 'shuts the simulator down only once' do
        worker = worker_for(batch_inactivity_timeout: 60)
        allow(worker).to receive(:seconds_since_worker_output).and_return(61)

        expect(worker).to receive(:`).once

        worker.shutdown_stalled_simulators_if_needed
        worker.shutdown_stalled_simulators_if_needed
      end

      it 'arms again for the next batch the worker runs' do
        worker = worker_for(batch_inactivity_timeout: 60)
        allow(worker).to receive(:seconds_since_worker_output).and_return(61)

        expect(worker).to receive(:`).twice

        worker.shutdown_stalled_simulators_if_needed
        worker.arm_stall_watchdog
        worker.shutdown_stalled_simulators_if_needed
      end

      def stalled_worker(options = {})
        worker = worker_for({ batch_inactivity_timeout: 60, batch_stall_kill_grace: 120 }.merge(options))
        worker.arm_stall_watchdog
        allow(worker).to receive(:seconds_since_worker_output).and_return(61)
        allow(worker).to receive(:`)
        worker.instance_variable_set(:@pid, 4242)
        worker.shutdown_stalled_simulators_if_needed
        worker
      end

      it 'stops xcodebuild when the worker is still silent after its simulator was shut down' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(121)
        allow(worker).to receive(:descendant_pids).and_return([5150, 5151])

        expect(Process).to receive(:kill).with('KILL', 5151).ordered
        expect(Process).to receive(:kill).with('KILL', 5150).ordered

        worker.stop_stalled_xcodebuild_if_needed
      end

      it 'leaves xcodebuild alone when the worker started writing again after the shutdown' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(121)
        worker.note_worker_output

        expect(Process).not_to receive(:kill)

        worker.stop_stalled_xcodebuild_if_needed
      end

      it 'waits out the grace period before stopping xcodebuild' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(119)

        expect(Process).not_to receive(:kill)

        worker.stop_stalled_xcodebuild_if_needed
      end

      it 'leaves the worker alone until stopping xcodebuild has been tried' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(121)

        expect(Process).not_to receive(:kill)

        worker.kill_stalled_worker_if_needed
      end

      it 'stops the worker when it is still silent after its xcodebuild was stopped' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(121)
        allow(worker).to receive(:descendant_pids).and_return([])
        worker.stop_stalled_xcodebuild_if_needed

        expect(Process).to receive(:kill).with('KILL', 4242)

        worker.kill_stalled_worker_if_needed
      end

      it 'leaves the worker alone when it started writing again after xcodebuild was stopped' do
        worker = stalled_worker
        allow(worker).to receive(:seconds_since).and_return(121)
        allow(worker).to receive(:descendant_pids).and_return([])
        worker.stop_stalled_xcodebuild_if_needed
        worker.note_worker_output

        expect(Process).not_to receive(:kill)

        worker.kill_stalled_worker_if_needed
      end

      it 'arms again when the batch starts writing after an escalation' do
        worker = stalled_worker
        worker.note_worker_output

        expect(worker).to receive(:`).with(/xcrun simctl shutdown A00/)

        worker.shutdown_stalled_simulators_if_needed
      end

      it 'is turned off by a :batch_inactivity_timeout of zero' do
        worker = worker_for(batch_inactivity_timeout: 0)
        allow(worker).to receive(:seconds_since_worker_output).and_return(10_000)

        expect(worker).not_to receive(:`)

        worker.shutdown_stalled_simulators_if_needed
      end

      describe 'a batch that keeps writing but finishes no test' do
        def chatty_but_stuck_worker(options = {})
          worker = worker_for(
            {
              batch_inactivity_timeout: 60,
              batch_no_progress_timeout: 600,
              batch_stall_kill_grace: 120
            }.merge(options)
          )
          worker.arm_stall_watchdog
          allow(worker).to receive(:seconds_since_worker_output).and_return(1)
          allow(worker).to receive(:seconds_since_batch_progress).and_return(601)
          allow(worker).to receive(:`)
          worker.instance_variable_set(:@pid, 4242)
          worker
        end

        it 'shuts the simulator down when no test has finished for too long' do
          worker = chatty_but_stuck_worker

          expect(worker).to receive(:`).with(/xcrun simctl shutdown A00/)

          worker.shutdown_stalled_simulators_if_needed
        end

        it 'leaves the batch alone while its tests keep finishing' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since_batch_progress).and_return(599)

          expect(worker).not_to receive(:`)

          worker.shutdown_stalled_simulators_if_needed
        end

        # The whole point of the measure: a batch whose every test times out keeps printing
        # relaunch chatter, so output must not be read as a recovery here the way it is when the
        # batch went silent.
        it 'does not let relaunch chatter restart the ladder' do
          worker = chatty_but_stuck_worker
          worker.shutdown_stalled_simulators_if_needed
          worker.note_worker_output
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([5150])

          expect(Process).to receive(:kill).with('KILL', 5150)

          worker.stop_stalled_xcodebuild_if_needed
        end

        # Stopping xcodebuild is meant to buy a retry inside the same worker, and a retry spends
        # minutes booting a simulator and installing the app before its first test finishes. Judged
        # by the measure that started the ladder, that retry still looks stalled.
        it 'leaves the worker alone while the retry its stopped xcodebuild bought is writing' do
          worker = chatty_but_stuck_worker
          worker.shutdown_stalled_simulators_if_needed
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          worker.stop_stalled_xcodebuild_if_needed
          worker.note_worker_output

          expect(Process).not_to receive(:kill)

          worker.kill_stalled_worker_if_needed
        end

        it 'still stops a worker that its stopped xcodebuild never freed' do
          worker = chatty_but_stuck_worker
          worker.shutdown_stalled_simulators_if_needed
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          worker.stop_stalled_xcodebuild_if_needed

          expect(Process).to receive(:kill).with('KILL', 4242)

          worker.kill_stalled_worker_if_needed
        end

        def stall_the_ladder(worker)
          worker.shutdown_stalled_simulators_if_needed
          worker.stop_stalled_xcodebuild_if_needed
          worker.note_worker_output
        end

        # One retry is worth the batch's window spent twice over; a batch that stalls the same way
        # again and again is not worth the whole job's timeout.
        it 'stops the worker on the next stall once the reprieve is spent' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          stall_the_ladder(worker)
          stall_the_ladder(worker)

          expect(Process).to receive(:kill).with('KILL', 4242)

          worker.kill_stalled_worker_if_needed
        end

        it 'is turned off by a :batch_stall_reprieve_count of zero' do
          worker = chatty_but_stuck_worker(batch_stall_reprieve_count: 0)
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          stall_the_ladder(worker)

          expect(Process).to receive(:kill).with('KILL', 4242)

          worker.kill_stalled_worker_if_needed
        end

        # A finished test is proof the batch is moving, unlike output on its own, so it has to be a
        # full reset — reprieves included — or a batch that stalls twice an hour apart would run out
        # of them on a run that was making progress all along.
        it 'hands the reprieve back once a test finishes' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          stall_the_ladder(worker)
          worker.note_batch_progress
          stall_the_ladder(worker)

          expect(Process).not_to receive(:kill)

          worker.kill_stalled_worker_if_needed
        end

        # Left expired, the batch's own clock would call the retry stalled the moment it is noticed
        # and shut down the simulator it is still booting. The stub the other examples lean on
        # cannot show that — it answers the same number whatever the clock does — so put a real,
        # genuinely stale timestamp on the batch and let the measure run for itself.
        it 'starts the batch window over for the retry' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          worker.shutdown_stalled_simulators_if_needed
          worker.stop_stalled_xcodebuild_if_needed
          worker.instance_variable_set(
            :@last_batch_progress_at,
            Process.clock_gettime(Process::CLOCK_MONOTONIC) - 3600
          )
          allow(worker).to receive(:seconds_since_batch_progress).and_call_original
          worker.note_worker_output

          expect(worker).not_to receive(:`)

          worker.shutdown_stalled_simulators_if_needed
        end

        # The worker is reused for batch after batch, so a batch that spends its reprieve must not
        # leave the next one without any.
        it 'hands the reprieves back for the next batch the worker runs' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          stall_the_ladder(worker)
          worker.arm_stall_watchdog
          stall_the_ladder(worker)

          expect(Process).not_to receive(:kill)

          worker.kill_stalled_worker_if_needed
        end

        it 'can stop the worker again on a later batch' do
          worker = chatty_but_stuck_worker
          allow(worker).to receive(:seconds_since).and_return(121)
          allow(worker).to receive(:descendant_pids).and_return([])
          allow(Process).to receive(:kill)
          stall_the_ladder(worker)
          stall_the_ladder(worker)
          worker.kill_stalled_worker_if_needed
          worker.arm_stall_watchdog
          stall_the_ladder(worker)
          stall_the_ladder(worker)

          expect(Process).to receive(:kill).with('KILL', 4242)

          worker.kill_stalled_worker_if_needed
        end

        # A worker given up on by #wait_for_exit still runs the batches after it.
        it 'stops counting the worker as abandoned' do
          worker = chatty_but_stuck_worker
          worker.instance_variable_set(:@abandoned, true)

          worker.arm_stall_watchdog

          expect(worker.abandoned?).to be(false)
        end

        it 'stands down as soon as a test finishes' do
          worker = chatty_but_stuck_worker
          worker.shutdown_stalled_simulators_if_needed
          worker.note_batch_progress
          allow(worker).to receive(:seconds_since).and_return(121)

          expect(Process).not_to receive(:kill)

          worker.stop_stalled_xcodebuild_if_needed
        end

        it 'is turned off by a :batch_no_progress_timeout of zero' do
          worker = chatty_but_stuck_worker(batch_no_progress_timeout: 0)
          allow(worker).to receive(:seconds_since_batch_progress).and_return(10_000)

          expect(worker).not_to receive(:`)

          worker.shutdown_stalled_simulators_if_needed
        end
      end

      describe 'standing down for a batch that is already over' do
        it 'is still on guard while the child has written nothing' do
          worker = worker_for
          reader, _writer = IO.pipe
          worker.instance_variable_set(:@reader, reader)

          expect(worker.batch_finished?).to be(false)
        end

        it 'stands down once the child has written its result' do
          worker = worker_for
          reader, writer = IO.pipe
          worker.instance_variable_set(:@reader, reader)
          writer.puts('true')

          expect(worker.batch_finished?).to be(true)
        end

        it 'stands down once the child is gone and its end of the pipe is closed' do
          worker = worker_for
          reader, writer = IO.pipe
          worker.instance_variable_set(:@reader, reader)
          writer.close

          expect(worker.batch_finished?).to be(true)
        end

        it 'is still on guard before the pipe has been opened' do
          expect(worker_for.batch_finished?).to be(false)
        end
      end
    end

    describe '#wait_for_exit' do
      def worker_with_pid(pid, options = {})
        worker = ParallelTestBatchWorker.new(
          { test_batch_results: [], batch_index: 2 }.merge(options)
        )
        worker.instance_variable_set(:@pid, pid)
        worker
      end

      it 'waits for a worker the watchdog never had to stop' do
        worker = worker_with_pid(11)

        expect(Process).to receive(:wait).with(11)

        worker.wait_for_exit
        expect(worker.abandoned?).to be(false)
      end

      it 'reaps a stopped worker as soon as it is gone' do
        worker = worker_with_pid(11, killed_worker_reap_grace: 60)
        worker.instance_variable_set(:@worker_killed, true)

        expect(Process).to receive(:waitpid).with(11, Process::WNOHANG).and_return(11)
        expect(Process).not_to receive(:wait)

        worker.wait_for_exit
        expect(worker.abandoned?).to be(false)
      end

      it 'gives up on a stopped worker that the kill did not remove' do
        worker = worker_with_pid(11, killed_worker_reap_grace: 0)
        worker.instance_variable_set(:@worker_killed, true)
        allow(Process).to receive(:waitpid).with(11, Process::WNOHANG).and_return(nil)

        expect(Process).not_to receive(:wait)

        worker.wait_for_exit
        expect(worker.abandoned?).to be(true)
      end

      it 'does not raise when the worker was already reaped' do
        worker = worker_with_pid(11)
        allow(Process).to receive(:wait).and_raise(Errno::ECHILD)

        expect { worker.wait_for_exit }.not_to raise_error
      end
    end

    describe '#process_results' do
      before(:each) do
        @worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 2 })
        allow(@worker).to receive(:reroute_stdout_to_logfile)
        allow(@worker).to receive(:exit!)
        allow(@worker).to receive(:start_test_status_monitor)
        logfile = StringIO.new
        @worker.instance_variable_set(:@logfile, logfile)
        
        allow(File).to receive(:foreach).and_yield('')
        reader_writer = StringIO.new
        pipes = [
          reader_writer,
          reader_writer
        ]
        allow(reader_writer).to receive(:close)
        allow(reader_writer).to receive(:gets) do
          reader_writer.string
        end
        allow(IO).to receive(:pipe).and_return(pipes)
      end

      it 'resets :pid when done' do
        allow(Process).to receive(:fork).and_return(11)
        @worker.run({})
        @worker.process_results
        expect(@worker.pid).to be_nil
      end

      it 'updates :test_batch_results with a pass' do
        allow(Process).to receive(:fork) do |&block|          
          allow(RetryingScan).to receive(:run).and_return(true)
          block.call()
        end
        test_batch_results = @worker.instance_variable_get(:@options)[:test_batch_results]
        allow(File).to receive(:foreach)
        @worker.run({})
        @worker.process_results
        expect(test_batch_results.last).to eq(true)
      end

      it 'updates :test_batch_results with a fail' do
        allow(Process).to receive(:fork) do |&block|          
          allow(RetryingScan).to receive(:run).and_return(false)
          block.call()
        end
        test_batch_results = @worker.instance_variable_get(:@options)[:test_batch_results]
        allow(File).to receive(:foreach)
        @worker.run({})
        @worker.process_results
        expect(test_batch_results.last).to eq(false)
      end

      it 'counts an abandoned batch as failed without reading its pipe' do
        allow(Process).to receive(:fork).and_return(11)
        @worker.run({})
        @worker.instance_variable_set(:@abandoned, true)
        test_batch_results = @worker.instance_variable_get(:@options)[:test_batch_results]

        expect(@worker.instance_variable_get(:@reader)).not_to receive(:gets)

        @worker.process_results
        expect(test_batch_results.last).to eq(false)
      end
    end

    describe '#reroute_stdout_to_logfile' do
      it 'properly sets up STDOUT STDERR to print to the logfile' do
        worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 5 })
        pipes = [
          OpenStruct.new,
          OpenStruct.new
        ]
        
        allow(IO).to receive(:pipe).and_return(pipes)
        allow(Dir).to receive(:mktmpdir).and_return('path/to/tmpfile')
        worker.open_interprocess_communication
        
        mock_logfile = OpenStruct.new
        expect(File).to receive(:open).with('path/to/tmpfile/parallel-test-batch-6.log', 'w').and_return(mock_logfile)
        expect(pipes[0]).to receive(:close)

        expect($stdout).to receive(:reopen).with(mock_logfile)
        expect($stderr).to receive(:reopen).with(mock_logfile)
        worker.reroute_stdout_to_logfile
      end

      it 'properly prints out the results when completed' do
        worker = ParallelTestBatchWorker.new({ test_batch_results: [], batch_index: 5 })
        mock_writer = StringIO.new

        mock_logfile = OpenStruct.new
        worker.instance_variable_set(:@logfile, mock_logfile)
        worker.instance_variable_set(:@writer, mock_writer)

        expect(mock_logfile).to receive(:close)
        expect(mock_writer).to receive(:puts).with('false')
        expect(mock_writer).to receive(:close)
        worker.handle_child_process_results(false)
      end
    end

    describe '#read_test_statuses' do
      it 'counts a finished test as progress and everything else as mere output' do
        Dir.mktmpdir do |directory|
          worker = ParallelTestBatchWorker.new(buildlog_path: directory, batch_index: 0, test_batch_results: [])
          log_path = File.join(directory, 'scan.log')
          offsets = {}
          original_stdout = $stdout
          $stdout = StringIO.new
          begin
            File.write(log_path, "Restarting after unexpected exit, crash, or test timeout\n")
            worker.read_test_statuses(offsets)
            expect(worker.instance_variable_get(:@last_batch_progress_at)).to be_nil

            File.open(log_path, 'a') do |log|
              log.puts("Test Case '-[BettermeUITests.ExampleUITests testOne]' passed (1.2 seconds).")
            end
            worker.read_test_statuses(offsets)
            expect(worker.instance_variable_get(:@last_batch_progress_at)).not_to be_nil
          ensure
            $stdout = original_stdout
          end
        end
      end

      it 'reads only the current run and its attempt logs' do
        Dir.mktmpdir do |directory|
          old_run = File.join(directory, 'run-old', 'attempt-1')
          current_run = File.join(directory, 'run-current', 'attempt-1')
          FileUtils.mkdir_p([old_run, current_run])
          File.write(File.join(old_run, 'scan.log'), "Test Case '-[BettermeUITests.ExampleUITests testOld]' passed (0.1 seconds).\n")
          File.write(File.join(current_run, 'scan.log'), "Test Case '-[BettermeUITests.ExampleUITests testCurrent]' passed (0.1 seconds).\nTest Case '-[BettermeUITests.ExampleUITests testSkipped]' skipped (0.0 seconds).\nTest case 'BettermeUITests.ExampleUITests.testModernSkip()' skipped on 'iPhone 13 Pro Max Clone 1' (0.005 seconds)\n")
          worker = ParallelTestBatchWorker.new(buildlog_path: directory, batch_index: 0, test_batch_results: [], scan_devices_override: [OpenStruct.new(name: 'iPhone 13 Pro Max Clone 1')])
          worker.instance_variable_set(:@monitor_log_path, File.join(directory, 'run-current'))
          output = StringIO.new
          original_stdout = $stdout
          $stdout = output
          begin
            worker.read_test_statuses({})
          ensure
            $stdout = original_stdout
          end
          expect(output.string.uncolorize.lines).to eq([
            "▸ ✓ [batch 1] [ExampleUITests] testCurrent (0.1 seconds)\n",
            "▸ ø [batch 1] [ExampleUITests] testSkipped (0.0 seconds)\n",
            "▸ ø [batch 1] [ExampleUITests] testModernSkip (0.005 seconds)\n"
          ])
          expect(output.string).to include("▸ ø [batch 1] [ExampleUITests] testSkipped (0.0 seconds)".magenta)
        end
      end

      it 'prints only new test events, including events after a log is truncated for a retry' do
        Dir.mktmpdir do |directory|
          worker = ParallelTestBatchWorker.new(buildlog_path: directory, batch_index: 1, test_batch_results: [])
          log_path = File.join(directory, 'Betterme-Acceptance.log')
          offsets = {}
          output = StringIO.new
          original_stdout = $stdout
          $stdout = output
          begin
            File.write(log_path, '')
            worker.read_test_statuses(offsets)
            File.write(log_path, "Technical worker detail\nTest Case '-[BettermeUITests.ExampleUITests testOne]' started (Iteration 1 of 3).\n")
            worker.read_test_statuses(offsets)
            worker.read_test_statuses(offsets)
            File.open(log_path, 'a') { |log| log.puts("Test Case '-[BettermeUITests.ExampleUITests testOne]' passed (1.2 seconds).") }
            worker.read_test_statuses(offsets)
            File.open(log_path, 'a') { |log| log.write("Test Case '-[BettermeUITests.ExampleUITests testPartial]' sta") }
            worker.read_test_statuses(offsets)
            File.open(log_path, 'a') { |log| log.write("rted.\n") }
            worker.read_test_statuses(offsets)
            File.write(log_path, "Test Case '-[BettermeUITests.ExampleUITests testOne]' failed (0.2 seconds).\n")
            worker.read_test_statuses(offsets)
          ensure
            $stdout = original_stdout
          end

          expect(output.string.uncolorize.lines).to eq([
            "▸ ✓ [batch 2] [ExampleUITests] testOne (1.2 seconds)\n",
            "▸ ✗ [batch 2] [ExampleUITests] testOne (0.2 seconds)\n"
          ])
          expect(output.string).to include("▸ ✓ [batch 2] [ExampleUITests] testOne (1.2 seconds)".magenta)
          expect(output.string).to include("▸ ✗ [batch 2] [ExampleUITests] testOne (0.2 seconds)".red)
        end
      end

      it 'prints each retry result without printing started events or worker details' do
        Dir.mktmpdir do |directory|
          worker = ParallelTestBatchWorker.new(buildlog_path: directory, batch_index: 0, test_batch_results: [])
          log_path = File.join(directory, 'scan.log')
          offsets = {}
          output = StringIO.new
          original_stdout = $stdout
          $stdout = output
          begin
            File.write(log_path, "Worker detail\nTest Case '-[BettermeUITests.ExampleUITests testRetry]' started (Iteration 1 of 3).\nTest Case '-[BettermeUITests.ExampleUITests testRetry]' failed (1.0 seconds).\n")
            worker.read_test_statuses(offsets)
            File.open(log_path, 'a') { |log| log.write("Test Case '-[BettermeUITests.ExampleUITests testRetry]' started (Iteration 2 of 3).\nTest Case '-[BettermeUITests.ExampleUITests testRetry]' passed (0.8 seconds).\n") }
            worker.read_test_statuses(offsets)
            worker.read_test_statuses(offsets)
          ensure
            $stdout = original_stdout
          end

          expect(output.string.uncolorize.lines).to eq([
            "▸ ✗ [batch 1] [ExampleUITests] testRetry (1.0 seconds) [attempt 1/3]\n",
            "▸ ✓ [batch 1] [ExampleUITests] testRetry (0.8 seconds) [attempt 2/3]\n"
          ])
        end
      end

      describe 'the language of a test' do
        let(:worker) { ParallelTestBatchWorker.new(buildlog_path: @directory, batch_index: 0, test_batch_results: []) }
        let(:offsets) { {} }
        let(:passed) { "Test Case '-[VisualSnapshotTests.ExampleTests testOne]' passed (0.1 seconds)." }
        let(:suite_passed) { "Test Suite 'Selected tests' passed at 2026-12-29 08:29:55.132." }

        around do |example|
          Dir.mktmpdir do |directory|
            @directory = directory
            example.run
          end
        end

        def logged_by(name, pid)
          "2026-12-29 08:33:12.053808+0200 #{name}[#{pid}:193662] [RTK] Executable image version: 11.0.0"
        end

        def labels_after(*lines)
          File.open(File.join(@directory, 'scan.log'), 'a') { |log| log.puts(lines) }
          output = StringIO.new
          original_stdout = $stdout
          $stdout = output
          worker.read_test_statuses(offsets)
          output.string.uncolorize.scan(/\[batch 1\](?: \[([^\]]+)\])? \[ExampleTests\]/).flatten
        ensure
          $stdout = original_stdout
        end

        it 'is the one the process that runs it was started with' do
          expect(worker).to receive(:language_of_process).with('100').once.and_return('pt-BR')
          expect(worker).to receive(:language_of_process).with('200').once.and_return('fi')

          expect(labels_after(logged_by('Betterme', 100), passed)).to eq(['pt-BR'])
          expect(labels_after(logged_by('Betterme', 100), logged_by('xcodebuild', 300), passed)).to eq(['pt-BR'])
          expect(labels_after(suite_passed, logged_by('Betterme', 100), logged_by('Betterme', 200), passed)).to eq(['fi'])
        end

        it 'follows a relaunch after a crash, which ends no suite' do
          allow(worker).to receive(:language_of_process).with('100').and_return('pt-BR')
          allow(worker).to receive(:language_of_process).with('200').and_return('fi')

          expect(labels_after(logged_by('Betterme', 100), passed, logged_by('Betterme', 200), passed)).to eq(%w[pt-BR fi])
        end

        it 'is left out rather than taken from the process before' do
          allow(worker).to receive(:language_of_process).with('100').and_return('pt-BR')
          allow(worker).to receive(:language_of_process).with('200').and_return(nil)

          expect(labels_after(logged_by('Betterme', 100), passed, suite_passed, passed)).to eq(['pt-BR', nil])
          expect(labels_after(logged_by('Betterme', 200), passed)).to eq([nil])
        end

        it 'is read from the arguments of the process' do
          pid = Process.spawn('/bin/sh', '-c', 'sleep 30; true', 'app', '-AppleLanguages', '(zh-Hant)', '-AppleLocale', 'zh-Hant_US')
          expect(worker.language_of_process(pid.to_s)).to eq('zh-Hant')
        ensure
          Process.kill('KILL', pid)
          Process.wait(pid)
          expect(worker.language_of_process(pid.to_s)).to be_nil
        end
      end

      it 'does not show an attempt for a skipped test' do
        worker = ParallelTestBatchWorker.new(buildlog_path: '', batch_index: 0, test_batch_results: [])
        line = "Test Case '-[BettermeUITests.ExampleUITests testSkipped]' skipped (0.1 seconds)."
        attempts = { 'BettermeUITests.ExampleUITests testSkipped' => [1, 3] }

        expect(worker.test_status_from_xcodebuild(line, attempts).uncolorize).to eq(
          '▸ ø [batch 1] [ExampleUITests] testSkipped (0.1 seconds)'
        )
      end
    end
  end
end
