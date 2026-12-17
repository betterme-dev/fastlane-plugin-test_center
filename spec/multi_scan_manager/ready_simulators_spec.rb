module TestCenter::Helper::MultiScanManager
  describe ReadySimulators do
    let(:events) { [] }

    def runner(timeout)
      log = events
      fake = Class.new { define_method(:prelaunch_simulators) { log << :scan_prelaunch } }.new
      fake.extend(ReadySimulators)
      fake.simulator_ready_timeout = timeout
      allow(fake).to receive(:`) { |command| log << command }
      fake
    end

    before(:each) do
      # What scan leaves behind after a reset: the simulator is erased, its device says Booted.
      allow(Scan).to receive(:devices).and_return([OpenStruct.new(udid: 'A00', state: 'Booted')])
      allow(SimulatorHelper).to receive(:wait_until_ready) { |udid, timeout| events << [udid, timeout] }
    end

    it 'boots an erased simulator and then waits for it' do
      runner(300).prelaunch_simulators
      expect(events).to eq([:scan_prelaunch, 'xcrun simctl boot A00 2>/dev/null', ['A00', 300]])
    end

    it 'leaves scan as it is when the timeout is 0 or missing' do
      runner(0).prelaunch_simulators
      runner(nil).prelaunch_simulators
      expect(events).to eq(%i[scan_prelaunch scan_prelaunch])
    end

    it 'hooks a method scan calls after it resets the simulators and before xcodebuild' do
      source = File.read(Scan::Runner.instance_method(:test_app).source_location.first)
      body = source[/def test_app.*?\n    end\n/m]
      expect(body.index('Simulator.reset(')).to be < body.index('prelaunch_simulators')
      expect(body.index('prelaunch_simulators')).to be < body.index('execute(')
    end
  end

  describe 'RetryingScan#scan_runner' do
    before(:each) { allow(RetryingScanHelper).to receive(:new).and_return(OpenStruct.new) }

    it 'waits only in a parallel iOS simulator batch' do
      allow(Scan::Runner).to receive(:new) { Object.new }
      parallel = RetryingScan.new(batch_index: 0, platform: :ios_simulator, simulator_ready_timeout: 120).scan_runner
      expect(parallel).to be_a(ReadySimulators)
      expect(parallel.simulator_ready_timeout).to eq(120)
      expect(RetryingScan.new(platform: :ios_simulator).scan_runner).not_to be_a(ReadySimulators)
      expect(RetryingScan.new(batch_index: 0, platform: :mac).scan_runner).not_to be_a(ReadySimulators)
    end

    it 'keeps a pristine clone on the first attempt and lets a retry erase it' do
      allow(Scan::Runner).to receive(:new) { Object.new }
      config = double
      allow(Scan).to receive(:config).and_return(config)
      scan = RetryingScan.new(batch_index: 0, platform: :ios_simulator, pristine_simulators: true)
      expect(config).to receive(:set).with(:reset_simulator, false).once
      2.times { scan.scan_runner }
    end

    it 'erases a worker simulator again for its next batch' do
      worker = ParallelTestBatchWorker.new(test_batch_results: [], batch_index: 0, pristine_simulators: true)
      seen = []
      %i[open_interprocess_communication close_parent_process_writer start_test_status_monitor].each { |m| allow(worker).to receive(m) }
      allow(Process).to receive(:fork) { seen << worker.instance_variable_get(:@options)[:pristine_simulators]; 1 }
      2.times { worker.run({}) }
      expect(seen).to eq([true, nil])
    end
  end

  describe 'TestBatchWorkerPool#pristine_clones?' do
    def pristine?(options)
      TestBatchWorkerPool.new({ platform: :ios_simulator }.merge(options)).pristine_clones?
    end

    it 'trusts only clones of a simulator this run has erased and built for' do
      expect(pristine?({})).to eq(true)
      expect(pristine?(test_without_building: true)).to eq(false)
      expect(pristine?(reuse_simulators_for_parallel_testruns: true)).to eq(false)
      expect(pristine?(platform: :mac)).to eq(false)
    end
  end
end
