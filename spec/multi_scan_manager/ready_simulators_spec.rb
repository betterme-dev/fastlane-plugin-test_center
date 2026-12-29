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
      expect(body.index('prelaunch_simulators')).to be < body.index(/^ +execute\b/)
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

  describe 'TestBatchWorkerPool#clones_state_message' do
    def message(erased: false, **options)
      pool = TestBatchWorkerPool.new({ platform: :ios_simulator, parallel_testrun_count: 2 }.merge(options))
      pool.instance_variable_set(:@simhelper, OpenStruct.new(cloned_from_erased: erased))
      pool.clones_state_message
    end

    it 'speaks of erasing only when scan is going to erase' do
      expect(message(reset_simulator: true)).to match(/erasing them/)
      expect(message(reset_simulator: true, erased: true)).to match(/keeping them/)
      expect(message(reset_simulator: false)).to match(/not erased/)
      expect(message).to match(/not erased/)
    end
  end

  describe 'TestBatchWorkerPool#pristine_clones?' do
    def pristine?(erased: true, **options)
      pool = TestBatchWorkerPool.new({ platform: :ios_simulator }.merge(options))
      pool.instance_variable_set(:@simhelper, OpenStruct.new(cloned_from_erased: erased))
      pool.pristine_clones?
    end

    it 'trusts only clones of a simulator this run has erased and built for' do
      expect(pristine?).to eq(true)
      expect(pristine?(test_without_building: true)).to eq(false)
      expect(pristine?(reuse_simulators_for_parallel_testruns: true)).to eq(false)
      expect(pristine?(platform: :mac)).to eq(false)
      expect(pristine?(erased: false)).to eq(false)
    end
  end

  describe 'TestBatchWorkerPool#setup_parallel_workers' do
    def set_up(erased:, timeout: 300)
      clones = %w[A B].map { |udid| [double(udid: udid, shutdown: nil, disable_hardware_keyboard: nil, boot: nil, delete: nil)] }
      helper = double(setup: nil, parallel_destination_simulators: clones, cloned_from_erased: erased)
      allow(SimulatorHelper).to receive(:new).and_return(helper)
      pool = TestBatchWorkerPool.new(platform: :ios_simulator, parallel_testrun_count: 2, simulator_ready_timeout: timeout)
      allow(pool).to receive(:at_exit)
      pool.setup_parallel_workers
    end

    it 'waits for every clone before there is a worker to run tests, on one shared deadline' do
      clock = 0
      allow(Process).to receive(:clock_gettime) { clock }
      events = []
      allow(SimulatorHelper).to receive(:wait_until_ready) { |udid, left| events << [udid, left]; clock += 290 }
      allow(ParallelTestBatchWorker).to receive(:new) { events << :worker }
      set_up(erased: true)
      expect(events).to eq([['A', 300], ['B', 10], :worker, :worker])
    end

    it 'leaves the wait to the workers when they erase the clones, and skips it when it is off' do
      expect(SimulatorHelper).not_to receive(:wait_until_ready)
      set_up(erased: false)
      set_up(erased: true, timeout: 0)
    end
  end

  describe 'the erase a clone relies on' do
    def original(udid)
      FastlaneCore::DeviceManager::Device.new(name: 'iPhone', udid: udid, os_type: 'iOS', os_version: '27.2', state: 'Shutdown', is_simulator: true)
    end

    def clone_of(device)
      allow(FastlaneCore::DeviceManager).to receive(:simulators).and_return([device])
      allow(Scan).to receive(:config).and_return(destination: ["platform=iOS Simulator,id=#{device.udid}"])
      allow(device).to receive(:clone).and_return(double(udid: 'clone', ios_version: '27.2', rename: nil))
      helper = SimulatorHelper.new(parallel_testrun_count: 1)
      helper.clone_destination_simulators(1)
      helper.cloned_from_erased
    end

    before(:each) { FastlaneCore::DeviceManager::Device.erased.clear }

    it 'counts only when it went through' do
      { 'GOOD' => 'true', 'BAD' => 'false' }.each do |udid, command|
        device = original(udid)
        allow(device).to receive(:`) { system(command) }
        device.reset
        expect(clone_of(device)).to eq(udid == 'GOOD')
      end
    end

    it 'does not count when nobody erased the original' do
      expect(clone_of(original('NEVER'))).to eq(false)
    end
  end
end
