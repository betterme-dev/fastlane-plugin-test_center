module TestCenter
  module Helper
    module MultiScanManager
      class RetryingScan
        def initialize(options = {})
          @options = options
          @retrying_scan_helper = RetryingScanHelper.new(@options)
        end

        # :nocov:
        def self.run(options)
          RetryingScan.new(options).run
        end
        # :nocov:

        def run
          try_count = @options[:try_count] || 1
          begin
            @retrying_scan_helper.before_testrun
            scan_runner.run
            @retrying_scan_helper.after_testrun
            true
          rescue FastlaneCore::Interface::FastlaneTestFailure => e
            @retrying_scan_helper.after_testrun(e)
            retry if @retrying_scan_helper.testrun_count < try_count
            # See below: scan reports a batch that ran nothing as failed tests, too
            retry if @retrying_scan_helper.retry_lost_batch?
            false
          rescue FastlaneCore::Interface::FastlaneBuildFailure => e
            @retrying_scan_helper.after_testrun(e)
            retry if @retrying_scan_helper.testrun_count < try_count
            # A batch that died before its first test ran nothing, so it is run again whatever
            # :try_count says — that count is about tests that ran and failed
            retry if @retrying_scan_helper.retry_lost_batch?
            false
          end
        end

        def scan_runner
          # Only the first attempt: a retry runs on a simulator the attempt before it has used, and
          # #before_testrun has put :reset_simulator back by then.
          Scan.config.set(:reset_simulator, false) if @options.delete(:pristine_simulators)

          runner = Scan::Runner.new
          runner.extend(ResultBundleReader)
          runner.result_bundle_path = @retrying_scan_helper.result_bundle_path

          # Only the parallel workers: they are the ones whose simulators all start at the same time.
          return runner unless @options[:batch_index] && @options[:platform] == :ios_simulator

          runner.extend(ReadySimulators)
          runner.simulator_ready_timeout = @options[:simulator_ready_timeout]
          runner
        end
      end
    end
  end
end
