require 'tmpdir'
require 'timeout'

module TestCenter::Helper::MultiScanManager
  describe 'DeviceProcessPool' do
    around(:each) do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        Timeout.timeout(60) { example.run }
      end
    end

    let(:iphone) { DeviceProcessPool::TestDevice.new('iPhone 17', 'PHONE') }
    let(:ipad) { DeviceProcessPool::TestDevice.new('iPad mini (A17 Pro)', 'PAD') }

    def path(name)
      File.join(@dir, name)
    end

    def wait_for
      sleep 0.05 until yield
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end


    # The child reopens $stdout, which a StringIO cannot take, so output is caught in a real file.
    def capture_stdout
      original = $stdout.dup
      File.open(path('stdout'), 'w') do |file|
        $stdout.reopen(file)
        yield
        $stdout.flush
      end
      File.read(path('stdout'), encoding: 'UTF-8')
    ensure
      $stdout.reopen(original)
      original.close
    end

    it 'runs two devices at the same time, each in a process of its own' do
      pool = DeviceProcessPool.new([iphone, ipad], 2)
      passed = nil
      capture_stdout do
        passed = pool.run do |device|
          File.write(path(device.udid), Process.pid.to_s)
          # Each one ends only after it has seen the other.
          wait_for { File.exist?(path('PHONE')) && File.exist?(path('PAD')) }
          true
        end
      end

      expect(passed).to be true
      pids = %w[PHONE PAD].map { |udid| File.read(path(udid)).to_i }
      expect((pids + [Process.pid]).uniq.size).to eq(3)
    end

    it 'never runs more devices at once than it was told to' do
      devices = (1..4).map { |i| DeviceProcessPool::TestDevice.new("iPhone #{i}", "U#{i}") }
      capture_stdout do
        DeviceProcessPool.new(devices, 2).run do |device|
          File.write(path("running-#{device.udid}"), '')
          sleep 0.3
          File.write(path("seen-#{device.udid}"), Dir.glob(path('running-*')).size.to_s)
          File.delete(path("running-#{device.udid}"))
          true
        end
      end

      seen = Dir.glob(path('seen-*')).map { |file| File.read(file).to_i }
      expect(seen.size).to eq(4)
      expect(seen.max).to eq(2)
    end

    it 'fails when one device fails, whichever finishes last' do
      [iphone, ipad].each do |failing|
        passed = nil
        capture_stdout do
          passed = DeviceProcessPool.new([iphone, ipad], 2).run { |device| device != failing }
        end
        expect(passed).to be false
      end
    end

    it 'lets the other device finish when one raises, and names the one that did' do
      # fastlane prints nothing in its test mode. The stub comes along into the forked process.
      allow(FastlaneCore::UI).to receive(:error) { |message| puts message }
      output = capture_stdout do
        expect do
          DeviceProcessPool.new([iphone, ipad], 2).run do |device|
            raise 'no such simulator' if device == iphone

            sleep 0.5
            File.write(path('PAD'), 'finished')
            true
          end
        end.to raise_error(FastlaneCore::Interface::FastlaneError, /before it was done on 'iPhone 17',/)
      end

      expect(File.read(path('PAD'))).to eq('finished')
      expect(output).to match(/\[iPhone 17\].*no such simulator/)
    end

    it 'fails a device whose process was killed and cleans up after it' do
      cleaned = path('cleaned')
      pool = DeviceProcessPool.new([iphone], 2, cleanup: ->(pid) { File.write(cleaned, "#{pid} by #{Process.pid}") })
      capture_stdout do
        expect do
          pool.run do
            File.write(path('pid'), Process.pid.to_s)
            Process.kill('KILL', Process.pid)
            sleep
          end
        end.to raise_error(FastlaneCore::Interface::FastlaneError, /'iPhone 17'/)
      end

      expect(File.read(cleaned)).to eq("#{File.read(path('pid'))} by #{Process.pid}")
    end

    it 'has each process clean up after itself only' do
      pool = DeviceProcessPool.new([iphone, ipad], 2, cleanup: ->(pid) { File.write(path("cleaned-#{pid}"), Process.pid.to_s) })
      capture_stdout do
        pool.run do |device|
          File.write(path(device.udid), Process.pid.to_s)
          true
        end
      end

      pids = %w[PHONE PAD].map { |udid| File.read(path(udid)) }
      expect(Dir.children(@dir).grep(/cleaned/)).to match_array(pids.map { |pid| "cleaned-#{pid}" })
      pids.each { |pid| expect(File.read(path("cleaned-#{pid}"))).to eq(pid) }
    end

    it 'says on every line which device wrote it' do
      output = capture_stdout do
        DeviceProcessPool.new([iphone, ipad], 2).run do |device|
          puts "▸ ✓ from #{device.udid}"
          system('echo from a command')
          true
        end
      end

      expect(output).to include("[iPhone 17] ▸ ✓ from PHONE\n", "[iPad mini (A17 Pro)] ▸ ✓ from PAD\n")
      expect(output).to include("[iPhone 17] from a command\n")
    end

    it 'leaves no process holding the output of a device started before it' do
      pool = DeviceProcessPool.new([iphone, ipad], 2)
      capture_stdout do
        pool.run do |device|
          readers = pool.instance_variable_get(:@running).values.map { |process| process[:output][:reader].closed? }
          File.write(path(device.udid), readers.inspect)
          wait_for { File.exist?(path('PAD')) }
          true
        end
      end
      expect(File.read(path('PAD'))).to eq('[true]')
    end

    it 'keeps globals changed for one device away from the others' do
      ENV['MULTI_SCAN_SPEC'] = 'parent'
      capture_stdout do
        DeviceProcessPool.new([iphone, ipad], 1).run do |device|
          File.write(path(device.udid), ENV.fetch('MULTI_SCAN_SPEC'))
          ENV['MULTI_SCAN_SPEC'] = device.udid
          true
        end
      end
      expect(%w[PHONE PAD].map { |udid| File.read(path(udid)) }).to eq(%w[parent parent])
      expect(ENV.fetch('MULTI_SCAN_SPEC')).to eq('parent')
    ensure
      ENV.delete('MULTI_SCAN_SPEC')
    end

    describe 'cancelling' do
      # Runs the pool the way fastlane would: in a process that something else stops.
      def start_run
        Process.fork do
          Signal.trap('INT', 'DEFAULT') # RSpec has a handler of its own
          $stdout.reopen(path('run-output'), 'w')
          $stderr.reopen($stdout)
          pool = DeviceProcessPool.new([iphone, ipad], 2, cleanup: ->(pid) { File.write(path("cleaned-#{pid}"), Process.pid.to_s) })
          pool.run do |device|
            # A worker, with an xcodebuild of its own.
            worker = Process.fork do
              command = Process.spawn('sleep', '300')
              File.write(path("command-#{device.udid}"), command.to_s)
              Process.wait(command)
            end
            File.write(path("worker-#{device.udid}"), worker.to_s)
            File.write(path("device-#{device.udid}"), Process.pid.to_s)
            Process.wait(worker)
            true
          end
        ensure
          exit!(1)
        end
      end

      def started_pids
        names = %w[command worker device].product(%w[PHONE PAD]).map { |parts| path(parts.join('-')) }
        wait_for { names.all? { |name| File.size?(name) } }
        names.map { |name| File.read(name).to_i }
      end

      %w[TERM INT KILL].each do |signal|
        it "stops every process and cleans up on SIG#{signal}" do
          run = start_run
          pids = started_pids
          Process.kill(signal, run)
          Process.wait(run)

          wait_for { pids.none? { |pid| alive?(pid) } }
          %w[PHONE PAD].each do |udid|
            pid = File.read(path("device-#{udid}"))
            expect(File.read(path("cleaned-#{pid}"))).to eq(pid)
          end
        end
      end

      it 'cleans up once when the whole tree is signalled at the same time' do
        run = start_run
        pids = started_pids
        (pids + [run]).each { |pid| Process.kill('TERM', pid) }
        Process.wait(run)

        wait_for { pids.none? { |pid| alive?(pid) } }
        expect(Dir.children(@dir).grep(/cleaned/).size).to eq(2)
      end
    end
  end
end
