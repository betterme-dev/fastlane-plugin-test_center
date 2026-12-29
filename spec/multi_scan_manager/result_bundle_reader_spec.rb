module TestCenter::Helper::MultiScanManager
  describe ResultBundleReader do
    around(:each) { |example| Dir.mktmpdir { |dir| @dir = dir; example.run } }

    let(:bundle) { File.join(@dir, 'report.xcresult') }
    let(:cache) { {} }
    let(:runner) do
      Scan::Runner.new.tap do |runner|
        runner.extend(ResultBundleReader)
        runner.result_bundle_path = bundle
        runner.instance_variable_set(:@xcresults_before_run, [])
      end
    end

    before(:each) do
      allow(Scan).to receive(:cache).and_return(cache)
      allow(Scan).to receive(:config).and_return(
        { derived_data_path: @dir, output_directory: @dir, output_types: '', xcodebuild_formatter: 'xcpretty' }
      )
    end

    def results(failures)
      { bundle => { number_of_tests: 3, number_of_failures: failures, number_of_tests_excluding_retries: 3,
                    number_of_failures_excluding_retries: failures, number_of_skipped: 0, number_of_retries: 0 } }
    end

    it 'reads the bundle xcodebuild was told to write' do
      FileUtils.mkdir_p(bundle)
      expect(Trainer::TestParser).to receive(:auto_convert).with(hash_including(path: bundle)).and_return(results(1))
      expect(runner.trainer_test_results).to include(number_of_tests: 3, number_of_failures: 1)
    end

    it 'is a build failure when there is no bundle' do
      expect { runner.trainer_test_results }.to raise_error(FastlaneCore::Interface::FastlaneBuildFailure, /Cannot find .xcresult/)
    end

    it 'is a build failure when the bundle cannot be read' do
      FileUtils.mkdir_p(bundle)
      allow(Trainer::TestParser).to receive(:auto_convert).and_raise('Failed to execute xcresulttool command')
      expect { runner.trainer_test_results }.to raise_error(FastlaneCore::Interface::FastlaneBuildFailure, /xcresulttool/)
    end

    it 'gets the path of the current testrun, and has scan raise when a test fails' do
      helper = RetryingScanHelper.new(output_directory: @dir, destination: 'platform=iOS Simulator,id=A00', fail_build: false)
      expect(helper.scan_options[:xcargs]).to include("-resultBundlePath '#{helper.result_bundle_path}'")

      allow(RetryingScanHelper).to receive(:new).and_return(helper)
      expect(RetryingScan.new.scan_runner.result_bundle_path).to eq(bundle)

      config = OpenStruct.new(_values: {})
      allow(config).to receive(:values).and_return({})
      set = {}
      allow(config).to receive(:set) { |key, value| set[key] = value }
      allow(helper).to receive(:scan_config).and_return(config)
      allow(TestCenter::Helper::ScanHelper).to receive(:print_scan_parameters)
      helper.set_scan_config
      expect(set[:fail_build]).to be(true)
    end
  end
end
