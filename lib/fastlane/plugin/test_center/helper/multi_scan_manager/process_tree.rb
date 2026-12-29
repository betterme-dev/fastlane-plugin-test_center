module TestCenter
  module Helper
    module MultiScanManager
      module ProcessTree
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
      end
    end
  end
end
