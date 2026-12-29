module TestCenter
  module Helper
    module MultiScanManager
      # Lets the processes that test different devices start their tests together. Within one device
      # no batch starts before every clone is ready, because the first tests fail while the machine
      # is busy booting simulators; the clones of another device keep it exactly as busy.
      #
      # Every process holds a shared lock on one file while its clones warm up, so the file can be
      # locked exclusively only when nobody is warming up any more. The system drops the lock of a
      # process that dies, so nobody waits for it.
      #
      # Only those that already warm up are waited for. The processes start within moments of each
      # other and the clones take minutes, so that is all of them. With more devices than
      # :parallel_device_count, though, a later device warms up while the others are testing: making
      # them wait would leave the machine idle for most of the run.
      class CloneWarmup
        POLL_INTERVAL = 0.2

        # Without a path there is no other process to wait for.
        def initialize(path)
          @path = path
        end

        def hold
          return yield if @path.nil?

          File.open(@path, File::RDWR | File::CREAT) do |file|
            file.flock(File::LOCK_SH)
            begin
              yield
            ensure
              # Not left to the closing of the file: a process forked meanwhile would keep it open.
              file.flock(File::LOCK_UN)
            end
          end
        end

        # False when another device was still warming up after the timeout.
        def wait_for_others(timeout)
          return true if @path.nil?

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          File.open(@path, File::RDWR | File::CREAT) do |file|
            until file.flock(File::LOCK_EX | File::LOCK_NB)
              return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

              sleep POLL_INTERVAL
            end
            file.flock(File::LOCK_UN)
          end
          true
        end
      end
    end
  end
end
