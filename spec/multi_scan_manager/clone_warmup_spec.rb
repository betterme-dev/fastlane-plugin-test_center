require 'tmpdir'
require 'timeout'

module TestCenter::Helper::MultiScanManager
  describe 'CloneWarmup' do
    around(:each) do |example|
      Dir.mktmpdir do |dir|
        @lock = File.join(dir, 'warmup.lock')
        Timeout.timeout(30) { example.run }
      end
    end

    # Another device's process, warming its clones up until it is told to stop.
    def warm_up_elsewhere
      ready, ready_writer = IO.pipe
      stop, stop_writer = IO.pipe
      pid = Process.fork do
        stop_writer.close
        CloneWarmup.new(@lock).hold do
          ready_writer.puts('ready')
          stop.read
        end
      ensure
        exit!
      end
      ready_writer.close
      ready.gets
      yield(-> { stop_writer.close })
    ensure
      stop_writer.close unless stop_writer.closed?
      Process.wait(pid)
    end

    it 'waits until the clones of the other devices are ready too' do
      warm_up_elsewhere do |finish|
        Thread.new do
          sleep 0.5
          finish.call
        end
        warmup = CloneWarmup.new(@lock)
        warmup.hold {}
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect(warmup.wait_for_others(20)).to be true
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.4, 10)
      end
    end

    it 'gives up on another device when the time runs out' do
      warm_up_elsewhere do
        expect(CloneWarmup.new(@lock).wait_for_others(0.3)).to be false
      end
    end

    it 'does not wait when it runs alone' do
      warmup = CloneWarmup.new(nil)
      expect(warmup.hold { :clones }).to eq(:clones)
      expect(warmup.wait_for_others(20)).to be true
    end
  end
end
